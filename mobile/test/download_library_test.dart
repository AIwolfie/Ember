import 'dart:convert';
import 'dart:io';

import 'package:ember_flutter/screens/download/bloc/download_bloc.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  databaseFactory = databaseFactorySqflitePlugin;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const db = MethodChannel('com.tekartik.sqflite');

  test('offline library checks files in order and removes without rescanning',
      () async {
    final dir = await Directory.systemTemp.createTemp('ember-library-');
    addTearDown(() => dir.delete(recursive: true));
    final rows = <Map<String, String>>[];
    for (var i = 0; i < 20; i++) {
      final file = File('${dir.path}/sample-$i');
      if (i != 8) await file.create();
      rows.add({
        'videoId': 'item-$i',
        'trackData': jsonEncode({'videoId': 'item-$i'}),
        'filePath': file.path,
      });
    }
    var scans = 0;
    messenger.setMockMethodCallHandler(db, (call) async {
      switch (call.method) {
        case 'getDatabasesPath':
          return dir.path;
        case 'openDatabase':
          return {'id': 1};
        case 'query':
          final sql = call.arguments['sql'] as String;
          if (sql.contains('user_version')) {
            return [
              {'user_version': 2}
            ];
          }
          if (sql.contains('downloads')) {
            scans++;
            return rows;
          }
          return [];
        case 'update':
          return 1;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(db, null));
    final bloc = DownloadBloc();
    addTearDown(bloc.close);
    final loaded = await bloc.stream.first;
    expect(loaded.completed, hasLength(19));
    expect(loaded.completed.containsKey('item-8'), isFalse);
    expect(loaded.downloadedTracks.last['trackData']['videoId'], 'item-19');
    expect(await DatabaseService.instance.getDownload('item-8'), isNull);

    final removed = bloc.stream.first;
    bloc.add(DownloadRemoveEvent('item-3'));
    final updated = await removed;
    expect(updated.completed.containsKey('item-3'), isFalse);
    expect(updated.downloadedTracks, hasLength(18));
    expect(await File(rows[3]['filePath']!).exists(), isFalse);
    expect(await DatabaseService.instance.getDownload('item-3'), isNull);
    expect(scans, 1);
  });
}
