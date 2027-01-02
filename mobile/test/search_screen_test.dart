import 'dart:async';
import 'dart:convert';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/blocs/storage/storage_event.dart';
import 'package:ember_flutter/blocs/storage/storage_state.dart';
import 'package:ember_flutter/screens/search/search_screen.dart';
import 'package:ember_flutter/screens/playlist/playlist_screen.dart';
import 'package:ember_flutter/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

class _SearchStorage extends Fake implements StorageBloc {
  @override
  StorageState state = const StorageState();
  final actions = <StorageEvent>[];
  @override
  Stream<StorageState> get stream => const Stream.empty();
  @override
  void add(StorageEvent event) => actions.add(event);
}

class _SearchAudio extends Fake implements AudioBloc {
  final prepared = <String>[];
  final selected = <String>[];
  @override
  AudioState get state => const AudioState();
  @override
  Stream<AudioState> get stream => const Stream.empty();
  @override
  Future<void> prepareTrack(Map<String, String> track,
      {bool speculative = false}) async {
    if (speculative) prepared.add(track['videoId']!);
  }

  @override
  void add(AudioEvent event) {
    if (event is AudioPlayQueue) {
      selected.add(event.tracks[event.startIndex]['videoId']!);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const python = MethodChannel('com.example.ember/python');
  late _SearchAudio audio;
  late _SearchStorage storage;
  setUp(() {
    audio = _SearchAudio();
    storage = _SearchStorage();
  });
  tearDown(() => messenger.setMockMethodCallHandler(python, null));

  Future<void> openSearch(WidgetTester tester) async {
    await tester.pumpWidget(MultiBlocProvider(providers: [
      BlocProvider(create: (_) => ThemeCubit()),
      BlocProvider<StorageBloc>.value(value: storage),
      BlocProvider<AudioBloc>.value(value: audio),
    ], child: const MaterialApp(home: SearchScreen())));
  }

  testWidgets(
      'paste dispatches immediately and primes only the settled top result',
      (tester) async {
    final requests = <String>[];
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'search') return true;
      final query = call.arguments['query'] as String;
      requests.add(query);
      return jsonEncode([
        {'title': query, 'type': 'song', 'videoId': query, 'artist': 'Studio'}
      ]);
    });
    await openSearch(tester);
    final field = find.byType(TextField);
    await tester.enterText(field, 'studio');
    await tester.pump();
    expect(requests, ['studio']);
    await tester.enterText(field, 'studio mix');
    await tester.pump();
    expect(requests, ['studio', 'studio mix']);
    await tester.pump();
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 139));
    expect(audio.prepared, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(audio.prepared, ['studio mix']);
    expect(audio.selected, isEmpty);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pump();
    expect(audio.selected, ['studio mix']);
    expect(storage.actions.single, const StorageAddSearch('studio mix'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'Search has labeled Android touch targets for recent searches and moods',
      (tester) async {
    storage.state =
        const StorageState(searchHistory: ['Neon morning', 'Valley']);
    await openSearch(tester);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await tester.tap(find.byTooltip('Remove Valley'));
    expect(storage.actions.single, const StorageRemoveSearch('Valley'));
  });

  testWidgets('typing starts at 75 ms and queues only the latest search',
      (tester) async {
    final pending = <String, Completer<String>>{};
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'search') return true;
      expect(call.arguments['interactive'], isTrue);
      final query = call.arguments['query'] as String;
      final response = pending[query] = Completer<String>();
      return response.future;
    });
    await openSearch(tester);
    final field = find.byType(TextField);
    await tester.enterText(field, 'dr');
    await tester.enterText(field, 'dri');
    await tester.pump(const Duration(milliseconds: 74));
    expect(pending, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(pending.keys, ['dri']);
    for (final query in ['driv', 'drive', 'driver']) {
      await tester.enterText(field, query);
      await tester.pump(const Duration(milliseconds: 75));
    }
    expect(pending.keys, ['dri', 'driv']);
    pending['dri']!.complete('[]');
    await tester.pump();
    expect(pending.keys, ['dri', 'driv', 'driver']);
    pending['driv']!.complete('[]');
    pending['driver']!.complete('[]');
    await tester.pump();
    expect(find.text('No results found.'), findsOneWidget);
  });

  testWidgets('submitting an active query keeps a worker free for new input',
      (tester) async {
    final pending = Completer<String>();
    final queries = <String>[];
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'search') return true;
      queries.add(call.arguments['query'] as String);
      return pending.future;
    });
    await openSearch(tester);
    final field = find.byType(TextField);
    await tester.enterText(field, 'same query');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    await tester.enterText(field, 'same query extended');
    await tester.pump();
    pending.complete('[]');
    expect(queries, ['same query', 'same query extended']);
    await tester.pump();
    expect(find.text('No results found.'), findsOneWidget);
  });

  testWidgets(
      'typing invalidates stale responses before debounce and clear cancels work',
      (tester) async {
    final first = Completer<String>();
    final queries = <String>[];
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'search') return true;
      queries.add(call.arguments['query'] as String);
      return first.future;
    });
    await openSearch(tester);
    await tester.enterText(find.byType(TextField), 'before');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.enterText(find.byType(TextField), 'after');
    first.complete('[]');
    await tester.pump();
    expect(find.text('No results found.'), findsNothing);
    await tester.enterText(find.byType(TextField), '');
    await tester.pump(const Duration(milliseconds: 250));
    expect(queries, ['before']);
    expect(find.text('Search for your favorites'), findsOneWidget);
  });

  testWidgets('Albums filter opens the catalog page without preparing a song',
      (tester) async {
    final filters = <String?>[];
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'import_playlist') {
        return jsonEncode({'title': 'Tides', 'tracks': []});
      }
      if (call.method != 'search') return true;
      filters.add(call.arguments['filter']);
      return jsonEncode([
        {
          'title': 'Tides',
          'artist': 'Coast',
          'videoId': 'MPREtides',
          'type': 'album'
        },
        {
          'title': 'Unexpected Song',
          'artist': 'Someone',
          'videoId': 'song-id',
          'type': 'song'
        },
      ]);
    });
    await openSearch(tester);
    await tester.tap(find.text('Albums'));
    await tester.enterText(find.byType(TextField), 'Tides');
    await tester.pumpAndSettle();
    expect(filters, ['albums']);
    expect(find.text('Unexpected Song'), findsNothing);
    expect(find.byIcon(Icons.play_arrow), findsNothing);
    expect(find.byIcon(Icons.chevron_right_rounded), findsOneWidget);
    await tester.tap(find.byIcon(Icons.chevron_right_rounded));
    await tester.pumpAndSettle();
    expect(find.byType(PlaylistScreen), findsOneWidget);
    expect(
        tester
            .widget<PlaylistScreen>(find.byType(PlaylistScreen))
            .remoteIdentifier,
        'MPREtides');
    expect(audio.selected, isEmpty);
    expect(audio.prepared, isEmpty);
  });

  testWidgets(
      'failed remote search keeps library hits and retry updates the result list',
      (tester) async {
    storage.state = const StorageState(favorites: [
      {
        'videoId': 'local-id',
        'title': 'Night radio',
        'type': 'song',
        'artist': 'Home'
      },
    ]);
    var count = 0;
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method != 'search') return true;
      if (++count == 1) throw PlatformException(code: 'offline');
      return jsonEncode([
        {
          'videoId': 'remote-id',
          'type': 'song',
          'title': 'Night radio two',
          'artist': 'Remote'
        }
      ]);
    });
    await openSearch(tester);
    await tester.enterText(find.byType(TextField), 'Night radio');
    await tester.pumpAndSettle();
    expect(find.text('Night radio'), findsNWidgets(2));
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(count, 2);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Night radio two'), findsOneWidget);
  });

  testWidgets(
      'small phone with large text can browse and launch a mood without background queries',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'search') calls.add(call);
      return jsonEncode([
        {
          'videoId': 'long-title',
          'type': 'song',
          'title': 'Summer light that stretches to infinity',
          'artist': 'Three artists with long names'
        }
      ]);
    });
    await openSearch(tester);
    expect(calls, isEmpty);
    await tester.tap(find.text('Energize'));
    await tester.pumpAndSettle();
    expect(calls.single.arguments['filter'], 'songs');
    expect(calls.single.arguments['query'], 'upbeat pop');
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
