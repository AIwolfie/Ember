import 'dart:async';
import 'dart:convert';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/screens/search/search_screen.dart';
import 'package:ember_flutter/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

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
  setUp(() => audio = _SearchAudio());
  tearDown(() => messenger.setMockMethodCallHandler(python, null));

  Future<void> openSearch(WidgetTester tester) async {
    await tester.pumpWidget(MultiBlocProvider(providers: [
      BlocProvider(create: (_) => ThemeCubit()),
      BlocProvider(create: (_) => StorageBloc()),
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
    await tester.pumpWidget(const SizedBox());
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
}
