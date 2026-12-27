import 'dart:async';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import 'package:ember_flutter/screens/home/home_screen.dart';
import 'package:ember_flutter/screens/home/home_shelf.dart';
import 'package:ember_flutter/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

class TestAudio extends Fake implements AudioBloc {
  final queues = <AudioPlayQueue>[];
  @override
  AudioState get state => const AudioState();
  @override
  Stream<AudioState> get stream => const Stream.empty();
  @override
  void add(AudioEvent event) {
    if (event is AudioPlayQueue) queues.add(event);
  }

  @override
  Future<void> prepareTrack(Map<String, String> track,
      {bool speculative = false}) async {}
}

class TestHome extends Fake implements HomeBloc {
  TestHome(this.state);
  final changes = StreamController<HomeState>.broadcast();
  final loads = <HomeLoadRequested>[];
  @override
  HomeState state;
  @override
  Stream<HomeState> get stream => changes.stream;
  @override
  void add(HomeEvent event) {
    if (event is HomeLoadRequested) loads.add(event);
  }
}

final songs = [
  for (final (index, title) in [
    'Summer Glass',
    'Nightfall',
    'After Hours',
    'Midnight Sky',
    'On the Coast',
    'Daylight',
    'Crossroads',
    'Ocean Drive',
    'Pines',
    'Blue Hour',
    'Lost in Motion',
    'First Light'
  ].indexed)
    {
      'videoId': 's$index',
      'title': title,
      'type': 'song',
      'artist': [
        'June Park',
        'The Clovers',
        'Sienna Vale',
        'Palo',
        'River & Co',
        'Laurel'
      ][index % 6],
      'duration': '3:27'
    },
];

final samples = <Map<String, dynamic>>[
  {
    'layout': 'listen_again',
    'title': 'Listen again',
    'tracks': songs.take(4).toList()
  },
  {
    'layout': 'quick_picks',
    'title': 'Quick picks',
    'tracks': songs.skip(4).toList()
  },
  {
    'layout': 'mix_carousel',
    'title': 'Mixed for you',
    'mixes': [
      for (int i = 0; i < 2; i++)
        {
          'title': 'My Mix ${i + 1}',
          'subtitle': 'The Clovers, Sienna Vale, Palo',
          'tracks': songs.skip(4 * i).take(4).toList()
        },
    ]
  },
  {
    'layout': 'artists',
    'title': 'Artists to explore',
    'tracks': [
      for (final t in songs.take(4))
        {
          'title': t['artist']!,
          'videoId': 'art${t['videoId']}',
          'type': 'artist'
        },
    ]
  },
  {
    'layout': 'mood_hero',
    'title': 'Your Focus Mix',
    'subtitle': 'The Clovers, Sienna Vale, Palo',
    'mood': 'Focus',
    'tracks': songs
  },
];

void main() {
  testWidgets(
      'paged quick picks keep queue positions and labeled Android controls',
      (tester) async {
    final audio = TestAudio();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(BlocProvider<AudioBloc>.value(
        value: audio,
        child: MaterialApp(home: Scaffold(body: HomeShelf(samples[1])))));
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await tester.drag(find.byType(PageView), const Offset(-350, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pines'));
    expect(audio.queues.single.startIndex, 4);
    expect(audio.queues.single.tracks, songs.skip(4));
  });

  testWidgets('small phone and double text scale support every Home shelf',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final section in samples) {
      await tester.pumpWidget(BlocProvider<AudioBloc>.value(
          value: TestAudio(),
          child: MaterialApp(
              home: MediaQuery(
                  data: const MediaQueryData(
                      size: Size(320, 640), textScaler: TextScaler.linear(2)),
                  child: Scaffold(
                      body: ListView(children: [HomeShelf(section)]))))));
      expect(find.text(section['title']), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('mixed shelves queue only songs and use their filtered index',
      (tester) async {
    final audio = TestAudio();
    await tester.pumpWidget(BlocProvider<AudioBloc>.value(
        value: audio,
        child: MaterialApp(
            home: Scaffold(
                body: HomeShelf({
          'title': 'Weekend',
          'layout': 'carousel',
          'tracks': [
            songs.first,
            {'videoId': 'page', 'title': 'Album', 'type': 'album'},
            songs[1]
          ],
        })))));
    await tester.tap(find.byTooltip('Play all · Weekend'));
    await tester.tap(find.text('Nightfall'));
    expect(audio.queues.first.tracks, [songs.first, songs[1]]);
    expect(audio.queues.last.startIndex, 1);
  });

  testWidgets(
      'mood controls survive loading and errors and can return to For you',
      (tester) async {
    final home = TestHome(const HomeAILoading('Energize'));
    addTearDown(home.changes.close);
    await tester.pumpWidget(MultiBlocProvider(providers: [
      BlocProvider(create: (_) => ThemeCubit()),
      BlocProvider<HomeBloc>.value(value: home),
      BlocProvider<AudioBloc>.value(value: TestAudio()),
    ], child: const MaterialApp(home: Scaffold(body: HomeScreen()))));
    final before = tester.element(find.text('For you'));
    home.changes
        .add(home.state = const HomeError('Unavailable', mood: 'Energize'));
    await tester.pump();
    await tester.pump();
    expect(tester.element(find.text('For you')), same(before));
    await tester.tap(find.text('Retry'));
    expect(home.loads.single.mood, 'Energize');
    home.loads.single.completer?.complete();
    await tester.tap(find.text('For you'));
    expect(home.loads.last.mood, isNull);
    await tester.pump();
  });
}
