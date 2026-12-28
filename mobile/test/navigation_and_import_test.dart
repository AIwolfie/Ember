import 'dart:async';
import 'dart:convert';

import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/blocs/storage/storage_state.dart';
import 'package:ember_flutter/main.dart';
import 'package:ember_flutter/screens/about/about_screen.dart';
import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import 'package:ember_flutter/screens/home/home_screen.dart';
import 'package:ember_flutter/screens/library/library_screen.dart';
import 'package:ember_flutter/screens/search/search_screen.dart';
import 'package:ember_flutter/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

class _StubTheme extends Cubit<EmberThemeOption> implements ThemeCubit {
  _StubTheme() : super(EmberThemes.amber);
  @override
  Future<void> setTheme(EmberThemeOption theme) async {}
}

class _StubStorage extends Fake implements StorageBloc {
  @override
  StorageState get state => const StorageState();
  @override
  Stream<StorageState> get stream => const Stream.empty();
  @override
  Future<void> close() async {}
}

class _IdleAudio extends Fake implements AudioBloc {
  @override
  AudioState get state => const AudioState();
  @override
  Stream<AudioState> get stream => const Stream.empty();
  @override
  Future<void> prepareTrack(Map<String, String> track,
      {bool speculative = false}) async {}
}

class _StubHome extends Fake implements HomeBloc {
  final _ctrl = StreamController<HomeState>.broadcast();
  @override
  HomeState state = const HomeLoaded([
    {'title': 'Quick picks', 'layout': 'quick_picks', 'tracks': []},
  ], isColdStart: false);
  @override
  Stream<HomeState> get stream => _ctrl.stream;
  @override
  void add(HomeEvent event) {}
  @override
  Future<void> close() => _ctrl.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  databaseFactory = databaseFactorySqflitePlugin;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const python = MethodChannel('com.example.ember/python');
  const db = MethodChannel('com.tekartik.sqflite');

  tearDown(() {
    messenger.setMockMethodCallHandler(python, null);
    messenger.setMockMethodCallHandler(db, null);
  });

  testWidgets('swipe between tabs and glass navbar tap switches screens smoothly',
      (tester) async {
    final home = _StubHome();
    addTearDown(home.close);
    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider<ThemeCubit>(create: (_) => _StubTheme()),
          BlocProvider<StorageBloc>(create: (_) => _StubStorage()),
          BlocProvider<HomeBloc>.value(value: home),
          BlocProvider<AudioBloc>.value(value: _IdleAudio()),
        ],
        child: const MaterialApp(home: MainLayout()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(HomeScreen), findsOneWidget);

    // Swipe left from Home -> Search
    await tester.drag(find.byType(PageView).first, const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.byType(SearchScreen), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);

    // Swipe left from Search -> Library
    await tester.drag(find.byType(PageView).first, const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.byType(LibraryScreen), findsOneWidget);
    expect(find.text('Your Library'), findsOneWidget);

    // Tap About in glass bottom nav bar -> animates across to AboutScreen
    await tester.tap(find.byTooltip('About'));
    await tester.pumpAndSettle();
    expect(find.byType(AboutScreen), findsOneWidget);
    expect(find.text('Features'), findsOneWidget);

    // Tap Home in glass bottom nav bar -> returns to HomeScreen
    await tester.tap(find.byTooltip('Home'));
    await tester.pumpAndSettle();
    expect(find.byType(HomeScreen), findsOneWidget);
  });

  testWidgets(
      'single song import goes straight to Favorites without creating a playlist',
      (tester) async {
    final favRows = <Map<String, dynamic>>[];
    final playlists = <String>[];
    final playlistTracks = <Map<String, dynamic>>[];

    messenger.setMockMethodCallHandler(db, (call) async {
      switch (call.method) {
        case 'getDatabasesPath':
          return '/test/db';
        case 'openDatabase':
          return {'id': 1};
        case 'query':
          final sql = call.arguments['sql'].toString();
          if (sql.contains('user_version')) {
            return [
              {'user_version': 2}
            ];
          }
          if (sql.contains('FROM favorites')) {
            final args = call.arguments['arguments'] as List?;
            if (args != null && args.isNotEmpty) {
              return favRows
                  .where((r) => r['videoId'] == args.first)
                  .toList();
            }
            return favRows;
          }
          if (sql.contains('FROM playlists')) {
            return playlists.map((p) => {'name': p}).toList();
          }
          return <dynamic>[];
        case 'insert':
          final sql = call.arguments['sql'].toString();
          final args = call.arguments['arguments'] as List? ?? const [];
          if (sql.contains('INTO favorites')) {
            favRows.add({
              'videoId': args[0],
              'trackData': args[1],
              'timestamp': args[2],
            });
          } else if (sql.contains('INTO playlists')) {
            playlists.add(args[0].toString());
          } else if (sql.contains('INTO playlist_tracks')) {
            playlistTracks.add({'name': args[0], 'videoId': args[1]});
          }
          return 1;
        case 'update':
          return 1;
        default:
          return null;
      }
    });

    messenger.setMockMethodCallHandler(python, (call) async {
      if (call.method == 'import_playlist') {
        final url = call.arguments['identifier'] as String;
        if (url.contains('watch?v=')) {
          return jsonEncode({
            'title': 'Solo Hit',
            'kind': 'single',
            'tracks': [
              {
                'videoId': 'solo-1',
                'title': 'Solo Hit',
                'artist': 'Solo Artist',
                'duration': '3:20',
                'artworkUrl': '',
                'type': 'song',
              }
            ],
          });
        }
        return jsonEncode({
          'title': 'Road Trip',
          'kind': 'playlist',
          'tracks': [
            {
              'videoId': 'pl-1',
              'title': 'Track 1',
              'artist': 'Band A',
              'type': 'song',
            },
            {
              'videoId': 'pl-2',
              'title': 'Track 2',
              'artist': 'Band B',
              'type': 'song',
            },
          ],
        });
      }
      return '[]';
    });

    final storage = StorageBloc();
    addTearDown(storage.close);
    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider(create: (_) => ThemeCubit()),
          BlocProvider<StorageBloc>.value(value: storage),
          BlocProvider<AudioBloc>.value(value: _IdleAudio()),
        ],
        child: const MaterialApp(home: LibraryScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // Scroll to Import tile and tap it
    await tester.scrollUntilVisible(find.text('Import'), 200);
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();

    // 1. Import single song -> goes straight to Favorites
    await tester.enterText(
      find.byType(TextField),
      'https://music.youtube.com/watch?v=solo-1',
    );
    await tester.tap(find.text('Import Now'));
    await tester.pumpAndSettle();

    expect(storage.state.favorites.map((t) => t['videoId']), ['solo-1']);
    expect(storage.state.playlists, isEmpty);
    expect(playlists, isEmpty);
    expect(find.text('Added "Solo Hit" to Favorites'), findsOneWidget);

    // 2. Re-importing same single song keeps it in Favorites (never toggles off)
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      'https://music.youtube.com/watch?v=solo-1',
    );
    await tester.tap(find.text('Import Now'));
    await tester.pumpAndSettle();

    expect(storage.state.favorites.map((t) => t['videoId']), ['solo-1']);
    expect(find.text('"Solo Hit" is already in Favorites'), findsOneWidget);

    // 3. Importing a playlist creates the playlist instead of putting into Favorites
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      'https://music.youtube.com/playlist?list=PLroad',
    );
    await tester.tap(find.text('Import Now'));
    await tester.pumpAndSettle();

    expect(playlists, ['Road Trip']);
    expect(playlistTracks.map((t) => t['videoId']), ['pl-1', 'pl-2']);
    expect(find.text('Imported 2 tracks to "Road Trip"'), findsOneWidget);
  });
}
