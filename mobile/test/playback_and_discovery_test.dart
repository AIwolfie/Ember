import 'dart:async';
import 'dart:convert';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import 'package:ember_flutter/screens/player/full_player_screen.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/utils/result.dart';
import 'package:ember_flutter/utils/search_algorithm.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:sqflite/sqflite.dart';

typedef Track = Map<String, String>;
Track song(String id, [String? title, String? artist]) => {
      'videoId': id,
      'title': title ?? id,
      'artist': artist ?? 'Band $id',
      'type': 'song',
    };

class _Player extends Fake implements AudioPlayer {
  final states = StreamController<PlayerState>.broadcast();
  final prepared = <String>[];
  final played = <String>[];
  final preparing = <String, Completer<void>>{};
  final seeks = <int>[];
  int _index = 0;
  @override
  bool playing = false;
  @override
  ProcessingState processingState = ProcessingState.idle;
  @override
  AudioSource? audioSource;
  @override
  int? get currentIndex => audioSource == null ? null : _index;
  @override
  Future<void> seek(Duration? position, {int? index}) async {
    _index = index ?? _index;
    seeks.add(_index);
  }

  @override
  Duration get position => Duration.zero;
  @override
  Duration get duration => const Duration(minutes: 3);
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<int?> get currentIndexStream => const Stream.empty();
  @override
  Stream<PlayerException> get errorStream => const Stream.empty();
  @override
  Stream<PlayerState> get playerStateStream => states.stream;
  @override
  Future<Duration?> setAudioSource(
    AudioSource audioSource, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) async {
    this.audioSource = audioSource;
    _index = initialIndex ?? 0;
    final id = audioSource.sequence.first.tag.id as String;
    prepared.add(id);
    processingState = ProcessingState.loading;
    await preparing[id]?.future;
    processingState = ProcessingState.ready;
    return duration;
  }

  @override
  Future<void> play() async {
    playing = true;
    played.add(audioSource!.sequence[_index].tag.id as String);
    states.add(PlayerState(playing, processingState));
  }

  @override
  Future<void> pause() async {
    playing = false;
    states.add(PlayerState(playing, processingState));
  }

  @override
  Future<void> stop() async {
    processingState = ProcessingState.idle;
    await pause();
  }

  @override
  Future<void> dispose() => states.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  databaseFactory = databaseFactorySqflitePlugin;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const python = MethodChannel('com.example.ember/python');
  const db = MethodChannel('com.tekartik.sqflite');
  final resolutions = <String, Completer<void>>{};
  final calls = <String>[];
  final queries = <String>[];
  late _Player player;
  late AudioBloc audio;
  late List<String> started;

  setUp(() {
    resolutions.clear();
    calls.clear();
    queries.clear();
    started = [];
    player = _Player();
    messenger.setMockMethodCallHandler(db, (call) async {
      switch (call.method) {
        case 'getDatabasesPath':
          return '/test/db';
        case 'openDatabase':
          return {'id': 1};
        case 'query':
          queries.add(call.arguments['sql'] as String);
          if (call.arguments['sql'].toString().contains('user_version')) {
            return [
              {'user_version': 2}
            ];
          }
          return <dynamic>[];
        case 'insert':
          return 1;
        case 'update':
          return 1;
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'get_stream_url') {
        final id = call.arguments['videoId'] as String;
        calls.add(id);
        await resolutions[id]?.future;
        if (id == 'blocked') {
          return {'error': 'unavailable', 'permanent': 'true'};
        }
        return {'url': 'https://example.invalid/$id', 'error': ''};
      }
      if (call.method == 'set_playback_wakelock') return true;
      return '[]';
    });
    audio = AudioBloc(
      audioPlayer: player,
      onTrackStarted: (track) => started.add(track['videoId']!),
    );
  });

  tearDown(() async {
    for (final c in [...resolutions.values, ...player.preparing.values]) {
      if (!c.isCompleted) c.complete();
    }
    await audio.close();
    await Future<void>.delayed(Duration.zero);
    messenger.setMockMethodCallHandler(python, null);
    messenger.setMockMethodCallHandler(db, null);
  });

  Future<void> flush() async {
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('home displays usable tracks while personalized requests are pending',
      () async {
    final pending = Completer<String>();
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'get_home') {
        return jsonEncode([
          {
            'title': 'Quick Picks',
            'tracks': [song('preview'), song('preview')]
          },
        ]);
      }
      if (call.method == 'search' || call.method == 'mood_mix') {
        return pending.future;
      }
      if (call.method == 'set_playback_wakelock') return true;
      return '[]';
    });
    final home = HomeBloc();
    final preview = home.stream.firstWhere((s) => s is HomeLoaded);
    home.add(const HomeLoadRequested());
    try {
      final state =
          await preview.timeout(const Duration(seconds: 2)) as HomeLoaded;
      expect(state.isRefreshing, isTrue);
      expect((state.sections.single['tracks'] as List).length, 1);
      expect(pending.isCompleted, isFalse);
      final finished =
          home.stream.firstWhere((s) => s is HomeLoaded && !s.isRefreshing);
      pending.complete('[]');
      await finished.timeout(const Duration(seconds: 2));
    } finally {
      if (!pending.isCompleted) pending.complete('[]');
      await home.close();
    }
  });

  test('muting a featured artist excludes collaborations too', () async {
    final rec = RecommenderService.instance;
    await rec.muteArtist('Guest');
    try {
      final tracks = rec.rankAndFilterCandidates(sourceLists: [
        [song('duet', 'Track', 'Lead feat. Guest'), song('solo')],
      ]);
      expect(tracks.map((track) => track['videoId']), ['solo']);
    } finally {
      await rec.muteArtist('Guest', muted: false);
    }
  });

  test('overlapping refreshes share one request and keep the visible feed',
      () async {
    final refresh = Completer<String>();
    var requests = 0;
    var radioRequests = 0;
    String feed(String name) => jsonEncode([
          {
            'title': name,
            'tracks': [song(name)]
          }
        ]);
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'get_home') {
        if (++requests == 1) return feed('First');
        return refresh.future;
      }
      if (call.method == 'similar') {
        radioRequests++;
        return jsonEncode([song('radio')]);
      }
      if (call.method == 'set_playback_wakelock') return true;
      return '[]';
    });
    final home = HomeBloc();
    try {
      final first = Completer<void>();
      home.add(HomeLoadRequested(forceRefresh: true, completer: first));
      await first.future.timeout(const Duration(seconds: 2));
      final visible = (home.state as HomeLoaded).sections;
      await PythonService.similar('keep-radio');
      queries.clear();
      final pulls = [Completer<void>(), Completer<void>()];
      for (final pull in pulls) {
        home.add(HomeLoadRequested(forceRefresh: true, completer: pull));
      }
      await flush();
      expect(requests, 2);
      expect(queries.where((q) => q.contains('play_events')), isEmpty);
      expect((home.state as HomeLoaded).sections, same(visible));
      expect((home.state as HomeLoaded).isRefreshing, isTrue);
      expect(pulls.every((pull) => !pull.isCompleted), isTrue);
      refresh.complete(feed('Updated'));
      await Future.wait(pulls.map((pull) => pull.future))
          .timeout(const Duration(seconds: 2));
      expect((home.state as HomeLoaded).isRefreshing, isFalse);
      expect((home.state as HomeLoaded).sections.single['title'], 'Updated');
      await PythonService.similar('keep-radio');
      expect(radioRequests, 1);
    } finally {
      if (!refresh.isCompleted) refresh.complete('[]');
      await home.close();
    }
  });

  test(
      'feedback prunes visible Home immediately and late catalog data stays filtered',
      () async {
    final refresh = Completer<String>();
    final hidden = song('hidden-track');
    final feed = jsonEncode([
      {
        'title': 'A shelf',
        'tracks': [
          hidden,
          song('collab', 'Together', 'River feat. Meadow'),
          song('keep'),
          {'type': 'artist', 'title': 'Meadow', 'videoId': 'artist-meadow'}
        ],
      }
    ]);
    var requests = 0;
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'get_home') {
        return ++requests == 1 ? feed : refresh.future;
      }
      if (call.method == 'set_playback_wakelock') return true;
      return '[]';
    });
    final home = HomeBloc();
    final rec = RecommenderService.instance;
    List<String> ids() => [
          for (final section in (home.state as HomeLoaded).sections)
            for (final track in (section['tracks'] as List))
              track['videoId'] as String,
        ];
    try {
      final first = Completer<void>();
      home.add(HomeLoadRequested(forceRefresh: true, completer: first));
      await first.future.timeout(const Duration(seconds: 3));
      expect(ids(),
          containsAll(['hidden-track', 'collab', 'keep', 'artist-meadow']));
      final pending = Completer<void>();
      home.add(HomeLoadRequested(forceRefresh: true, completer: pending));
      await flush();
      await rec.markNotInterested(hidden);
      await rec.muteArtist('Meadow');
      await flush();
      expect(ids(), ['keep']);
      expect((home.state as HomeLoaded).isRefreshing, isTrue);
      refresh.complete(feed);
      await pending.future.timeout(const Duration(seconds: 3));
      expect(ids(), ['keep']);
      expect((home.state as HomeLoaded).isRefreshing, isFalse);
    } finally {
      if (!refresh.isCompleted) refresh.complete(feed);
      await home.close();
      await rec.muteArtist('Meadow', muted: false);
      await rec.onTrackFavorited(hidden, true);
      await rec.onTrackFavorited(hidden, false);
    }
  });

  test(
      'mood refresh can promote a short discovery list and credits actual artists',
      () async {
    final calls = <String>[];
    messenger.setMockMethodCallHandler(python, (call) async {
      calls.add(call.method);
      if (call.method == 'mood_mix') {
        return jsonEncode([for (int i = 0; i < 14; i++) song('focus-$i')]);
      }
      if (call.method == 'set_playback_wakelock') return true;
      return '[]';
    });
    final home = HomeBloc();
    addTearDown(home.close);
    Future<HomeLoaded> load() async {
      final done = Completer<void>();
      home.add(HomeLoadRequested(
          mood: 'Focus', forceRefresh: true, completer: done));
      await done.future.timeout(const Duration(seconds: 3));
      return home.state as HomeLoaded;
    }

    final before = await load();
    expect(before.activeMood, 'Focus');
    expect(before.sections.first['tracks'], hasLength(12));
    expect(before.sections.last['tracks'], hasLength(2));
    final after = await load();
    expect(after.sections.first['tracks'].first['videoId'], 'focus-12');
    expect(after.sections.first['subtitle'], startsWith('Band focus-12'));
    expect(calls.where((name) => name == 'mood_mix'), hasLength(2));
    expect(calls, isNot(contains('get_home')));
  });

  test('new taste invalidates the shared affinity snapshot', () async {
    final service = RecommenderService.instance;
    await service.initializeAffinities();
    queries.clear();
    await service.initializeAffinities();
    expect(queries.where((q) => q.contains('play_events')), isEmpty);
    service.bumpTasteVersion();
    await Future.wait(
        [service.initializeAffinities(), service.initializeAffinities()]);
    expect(queries.where((q) => q.contains('play_events')), hasLength(1));
  });

  test('slow artist cards fill in after the playable feed finishes refreshing',
      () async {
    final artist = Completer<String>();
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'get_home') {
        return jsonEncode([
          {
            'title': 'Remote',
            'tracks': [song('a'), song('b'), song('c')]
          }
        ]);
      }
      if (call.method == 'search') {
        if (call.arguments['filter'] == 'artists') return artist.future;
        return jsonEncode([song('local-pick')]);
      }
      if (call.method == 'set_playback_wakelock') return true;
      return '[]';
    });
    final home = HomeBloc();
    try {
      final done = Completer<void>();
      home.add(HomeLoadRequested(forceRefresh: true, completer: done));
      await done.future.timeout(const Duration(seconds: 2));
      final first = home.state as HomeLoaded;
      expect(first.isRefreshing, isFalse);
      expect(first.sections.first['layout'], 'quick_picks');
      expect(first.sections.last['title'], 'Remote');
      final filled = home.stream.firstWhere((s) =>
          s is HomeLoaded &&
          s.sections.any((row) => row['layout'] == 'artists'));
      artist.complete(jsonEncode([
        {'videoId': 'artist-page', 'title': 'Band local-pick', 'type': 'artist'}
      ]));
      final updated =
          await filled.timeout(const Duration(seconds: 2)) as HomeLoaded;
      expect(updated.sections.first, same(first.sections.first));
      expect(updated.sections.last, same(first.sections.last));
      expect(updated.isRefreshing, isFalse);
    } finally {
      if (!artist.isCompleted) artist.complete('[]');
      await home.close();
    }
  });

  test('history and download reads are shared and history writes invalidate',
      () async {
    final database = DatabaseService.instance;
    await database.clearPlayHistory();
    queries.clear();
    final histories = await Future.wait([
      database.getPlayHistory(),
      database.getPlayHistory(),
    ]);
    expect(histories.first, same(histories.last));
    expect(queries.where((q) => q.contains('play_history')), hasLength(1));
    await database.addPlayHistory(song('history'));
    expect(await database.getPlayHistory(), isNot(same(histories.first)));
    await Future.wait([
      database.getDownload('tap'),
      database.getDownload('tap'),
    ]);
    expect(queries.where((q) => q.contains('downloads')).length,
        lessThanOrEqualTo(1));
  });

  test('old resolution cannot clear loading or start a newer selection',
      () async {
    resolutions['slow'] = Completer();
    resolutions['new'] = Completer();
    audio.add(AudioPlayQueue([song('slow')]));
    await flush();
    audio.add(AudioPlayQueue([song('new')]));
    await flush();
    expect(calls, ['slow', 'new']);
    resolutions['slow']!.complete();
    await flush();
    expect(audio.state.isFetchingStream, isTrue);
    expect(audio.state.currentTrack?['videoId'], 'new');
    expect(player.played, isEmpty);
    resolutions['new']!.complete();
    await flush();
    expect(player.played, ['new']);
    expect(started, ['new']);
    expect(audio.state.isFetchingStream, isFalse);
  });

  test('superseded player preparation cannot restart playback', () async {
    player.preparing['preparing'] = Completer();
    audio.add(AudioPlayQueue([song('preparing')]));
    await flush();
    expect(player.prepared, ['preparing']);
    audio.add(AudioPlayQueue([song('selected')]));
    await flush();
    player.preparing['preparing']!.complete();
    await flush();
    expect(player.played, ['selected']);
    expect(started, ['selected']);
  });

  test('repeated taps during buffering prepare the source and play only once',
      () async {
    final waiting = player.preparing['buffering'] = Completer<void>();
    audio.add(AudioPlayQueue([song('buffering')]));
    await flush();
    audio.add(AudioPlayQueue([song('buffering')]));
    await flush();
    expect(player.prepared, ['buffering']);
    waiting.complete();
    await flush();
    expect(player.played, ['buffering']);
    expect(started, ['buffering']);
  });

  test('a tapped song bypasses two stalled preloads without resolving twice',
      () async {
    final release = Completer<void>();
    final requests = <String>[];
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'get_stream_url') return true;
      final id = call.arguments['videoId'] as String;
      final background = call.arguments['preload'] == true;
      requests.add('$id:$background');
      if (background) await release.future;
      return {'url': 'https://example.invalid/$id'};
    });
    final preloads = [
      for (final id in ['p1', 'p2', 'tap-now', 'p4'])
        PythonService.getStreamUrl(id, preload: true),
    ];
    try {
      await flush();
      expect(requests, ['p1:true', 'p2:true']);
      final tapped = await PythonService.getStreamUrl('tap-now')
          .timeout(const Duration(seconds: 1));
      expect(tapped.data?['url'], 'https://example.invalid/tap-now');
      expect(requests, ['p1:true', 'p2:true', 'tap-now:false']);
    } finally {
      release.complete();
      await Future.wait(preloads);
    }
    expect(requests, ['p1:true', 'p2:true', 'tap-now:false', 'p4:true']);
  });

  test('lyrics follow seeks, boundaries and duplicate timestamps', () {
    final times = [1, 3, 3, 8].map((s) => Duration(seconds: s)).toList();
    expect(activeLyricIndex(times, Duration.zero), -1);
    expect(activeLyricIndex(times, const Duration(seconds: 3)), 2);
    expect(activeLyricIndex(times, const Duration(seconds: 12)), 3);
    expect(activeLyricIndex(times, const Duration(seconds: 2)), 0);
    expect(activeLyricIndex(const [], Duration.zero), -1);
  });

  test('replacing the queue drops obsolete background work before dispatch',
      () async {
    resolutions['slow-a'] = Completer<void>();
    resolutions['slow-b'] = Completer<void>();
    audio.add(AudioPlayQueue([
      song('starting'),
      song('slow-a'),
      song('slow-b'),
      song('obsolete'),
    ]));
    await flush();
    expect(calls, ['starting', 'slow-a', 'slow-b']);
    audio.add(AudioPlayQueue([song('replacement')]));
    await flush();
    expect(player.played.last, 'replacement');
    resolutions['slow-a']!.complete();
    resolutions['slow-b']!.complete();
    await flush();
    expect(calls, isNot(contains('obsolete')));
  });

  test('pause and clear during resolution prevent unintended playback',
      () async {
    resolutions['pausing'] = Completer();
    audio.add(AudioPlayQueue([song('pausing')]));
    await flush();
    audio.add(AudioPause());
    await flush();
    resolutions['pausing']!.complete();
    await flush();
    expect(player.played, isEmpty);
    audio.add(AudioResume());
    await flush();
    expect(player.played, ['pausing']);
    resolutions['clearing'] = Completer();
    audio.add(AudioPlayQueue([song('clearing')]));
    await flush();
    audio.add(AudioClear());
    await flush();
    resolutions['clearing']!.complete();
    await flush();
    expect(audio.state.queue, isEmpty);
    expect(player.played, ['pausing']);
  });

  test('permanently unavailable track is skipped without retries', () async {
    audio.add(AudioPlayQueue([song('blocked'), song('valid')]));
    await flush();
    expect(calls.where((s) => s == 'blocked'), hasLength(1));
    expect(player.played, ['valid']);
    expect(started, ['valid']);
  });

  test('buffered next song becomes ready without the third song', () async {
    resolutions['pending3'] = Completer();
    audio.add(AudioPlayQueue([song('head'), song('next'), song('pending3')]));
    await flush();
    expect(player.played, ['head']);
    expect(player.audioSource!.sequence.map((s) => s.tag.id), ['head', 'next']);
    resolutions['pending3']!.complete();
    await flush();
    expect(player.audioSource!.sequence.map((s) => s.tag.id),
        ['head', 'next', 'pending3']);
  });

  test('disk hits do not extend a signed URL lifetime', () {
    const now = 10000000;
    const url = 'https://example.invalid/song';
    expect(PythonService.remainingStreamTtl(url, now - 2699000, now), 1000);
    expect(PythonService.remainingStreamTtl('$url?expire=10020', now, now), 0);
    expect(
        PythonService.remainingStreamTtl('$url?expire=10060', now, now), 30000);
    expect(PythonService.remainingStreamTtl('', now, now), 0);
  });

  test('preparing metadata makes a subsequent tap independent of the bridge',
      () async {
    final track = song('instant');
    await audio.prepareTrack(track, speculative: true);
    expect(calls, ['instant']);
    expect(player.prepared, isEmpty);
    expect(player.played, isEmpty);
    expect(started, isEmpty);
    expect(audio.state.queue, isEmpty);
    // Hold all further provider responses. The prepared song must still play.
    resolutions['instant'] = Completer();
    audio.add(AudioPlayQueue([track]));
    await flush();
    expect(player.played, ['instant']);
    expect(started, ['instant']);
    expect(calls, ['instant']);
  });

  test(
      'a tap joins metadata work in progress, and pages never resolve as audio',
      () async {
    await audio.prepareTrack({...song('artist-page'), 'type': 'artist'});
    await audio.prepareTrack({...song('playlist-page'), 'type': 'playlist'});
    final pending = resolutions['inflight'] = Completer<void>();
    final track = song('inflight');
    final preparation = audio.prepareTrack(track, speculative: true);
    await flush();
    audio.add(AudioPlayQueue([track]));
    await flush();
    expect(calls, ['inflight']);
    expect(player.played, isEmpty);
    pending.complete();
    await preparation;
    await flush();
    expect(player.played, ['inflight']);
    expect(calls, ['inflight']);
  });

  test(
      'tapping a buffered song seeks, changing the playlist rebuilds the queue',
      () async {
    final queue = [song('buffer1'), song('buffer2'), song('buffer3')];
    audio.add(AudioPlayQueue(queue));
    await flush();
    audio.add(AudioPlayQueue(queue, startIndex: 1));
    await flush();
    expect(player.prepared, ['buffer1']);
    expect(player.seeks, [1]);
    expect(audio.state.currentTrack?['videoId'], 'buffer2');
    expect(started, ['buffer1', 'buffer2']);
    expect(audio.state.nativeIndexOffset, 0);
    audio.add(AudioPlayQueue(
        [song('buffer1'), song('buffer2'), song('new-tail')],
        startIndex: 1));
    await flush();
    expect(player.prepared, ['buffer1', 'buffer2']);
    expect(audio.state.queue.last['videoId'], 'new-tail');
    expect(audio.state.nativeIndexOffset, 1);
  });

  test('index reuses previous catalogue results for prefixes and filters',
      () async {
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'search') return true;
      return [
        song('s-preview', 'Northern Moon', 'Morning Signal'),
        {...song('p-preview', 'Northern Mix'), 'type': 'playlist'},
        {...song('a-preview', 'Northern Lights'), 'type': 'artist'},
      ];
    });
    await PythonService.search('norther', interactive: true);
    final index = PythonService.recentSearchIndex;
    expect(index.matches('northern', filterType: 'songs').single['videoId'],
        's-preview');
    expect(index.matches('northern', filterType: 'artists').single['videoId'],
        'a-preview');
    expect(index.matches('northern', filterType: 'playlists').single['videoId'],
        'p-preview');
    expect(index.matches('moon signal').single['videoId'], 's-preview');
    expect(identical(index, PythonService.recentSearchIndex), isTrue);
  });

  test('an old radio result cannot replace an explicitly selected queue',
      () async {
    final lateRadio = Completer<List<Track>>();
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'get_stream_url') {
        return {'url': 'https://example.invalid/audio'};
      }
      if (call.method == 'similar' && call.arguments['seedId'] == 'old-seed') {
        return lateRadio.future;
      }
      if (call.method == 'set_playback_wakelock') return true;
      return '[]';
    });
    audio.add(AudioPlayQueue([song('old-seed')]));
    await flush();
    expect(player.played, ['old-seed']);
    audio.add(AudioPlayQueue([song('replacement')]));
    await flush();
    lateRadio.complete([song('obsolete')]);
    await flush();
    expect(audio.state.queue.map((t) => t['videoId']), ['replacement']);
    expect(player.played, ['old-seed', 'replacement']);
  });

  test('old prefetch cannot overwrite a refreshed URL', () async {
    final stale = Completer<Track>();
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'get_stream_url') return true;
      if (call.arguments['forceRefresh'] == true) {
        return {'url': 'https://example.invalid/fresh'};
      }
      return stale.future;
    });
    final old = PythonService.getStreamUrl('race');
    await flush();
    await PythonService.getStreamUrl('race', forceRefresh: true);
    stale.complete({'url': 'https://example.invalid/stale'});
    await old;
    expect(PythonService.getCachedStreamUrlSync('race')?['url'],
        'https://example.invalid/fresh');
  });

  test(
      'search shares normalized requests and retries empty or failed responses',
      () async {
    var count = 0;
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'search') return true;
      count++;
      if (count == 1) throw PlatformException(code: 'offline');
      if (count == 2) return '[]';
      return [song('ok')];
    });
    expect((await PythonService.search('my query')).isFailure, isTrue);
    expect((await PythonService.search('my query')).data, isEmpty);
    final results = await Future.wait([
      PythonService.search('My   Query'),
      PythonService.search(' my query '),
    ]);
    expect(count, 3);
    expect(results.every((r) => r.data!.first['videoId'] == 'ok'), isTrue);
    expect(PythonService.getCachedSearch('MY QUERY'), isNotNull);
    expect(PythonService.getCachedSearch('my query', filterType: 'artists'),
        isNull);
  });

  test('local results, title plus artist, filters and typo ranking', () {
    final target = song('hit', 'Star Lake', 'Local Duo');
    final tracks = [
      song('other'),
      target,
      target,
      {...song('artist'), 'type': 'artist'}
    ];
    expect(SearchAlgorithm.localMatches(tracks, 'duo lake'), [target]);
    expect(SearchAlgorithm.localMatches(tracks, 'lake', filterType: 'artists'),
        isEmpty);
    final results =
        SearchAlgorithm.optimizeResults(tracks, 'LOCAL DUO   Star lake');
    expect(results.first, target);
    expect(results, hasLength(3));
    expect(SearchAlgorithm.optimizeResults(tracks, 'star lke').first, target);
    expect(SearchAlgorithm.optimizeResults(tracks, 'x').first, tracks.first);
  });

  test('slow or failed sources do not block a useful radio pool', () async {
    final slow = Completer<Result<List<Track>>>();
    final result = await RecommenderService.collectSources([
      slow.future,
      Future.value(Success([song('fast')])),
      Future.value(const Failure('offline')),
    ], minimum: 1, grace: Duration.zero);
    expect(result.single.single['videoId'], 'fast');
    expect(slow.isCompleted, isFalse);
    slow.complete(Success([song('late')]));
    await flush();
    expect(result, hasLength(1));
  });

  test('duplicate results from one source cannot manufacture consensus', () {
    final a = song('first');
    final b = song('second');
    final output = RecommenderService.instance.rankAndFilterCandidates(
      sourceLists: [
        [
          a,
          b,
          b,
          b,
          {...song('page'), 'type': 'playlist'},
          song('duplicate-seed', 'Seed (Lyrics)', 'Band')
        ]
      ],
      currentArtist: 'Band',
      seedTitle: 'Seed',
    );
    expect(output.map((t) => t['videoId']), ['first', 'second']);
  });

  test('unknown duration and short track skips follow the same rule', () {
    expect(DatabaseService.skippedEarly(5000, 0), isTrue);
    expect(DatabaseService.skippedEarly(5000, 12000), isFalse);
    expect(DatabaseService.skippedEarly(20000, 180000), isFalse);
  });

  test(
      'next and previous never drop silently during ProcessingState.loading and switch optimistically',
      () async {
    final queue = [song('first'), song('second'), song('third')];
    audio.add(AudioPlayQueue(queue));
    await flush();
    expect(player.played, ['first']);

    // Simulate ExoPlayer stuck in ProcessingState.loading on current item
    player.processingState = ProcessingState.loading;
    audio.add(AudioSeekToNext());
    await flush();
    expect(audio.state.currentTrack?['videoId'], 'second');
    expect(player.played.last, 'second');

    // Now buffered & ready: optimistic switch seeks directly inside playlist
    player.processingState = ProcessingState.ready;
    audio.add(AudioSeekToNext());
    await flush();
    expect(audio.state.currentTrack?['videoId'], 'third');
    expect(player.seeks, isNotEmpty);

    // Jump while loading falls back cleanly to AudioPlayQueue
    player.processingState = ProcessingState.loading;
    audio.add(const AudioJumpToQueueIndex(0));
    await flush();
    expect(audio.state.currentTrack?['videoId'], 'first');
    expect(player.played.last, 'first');
  });
}
