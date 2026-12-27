import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:path_provider/path_provider.dart';

import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/utils/result.dart';

// Events
abstract class DownloadEvent {}

class DownloadStartEvent extends DownloadEvent {
  final Map<String, String> track;
  DownloadStartEvent(this.track);
}

class DownloadRemoveEvent extends DownloadEvent {
  final String videoId;
  DownloadRemoveEvent(this.videoId);
}

class DownloadFailEvent extends DownloadEvent {
  final String videoId;
  DownloadFailEvent(this.videoId);
}

class DownloadProgressEvent extends DownloadEvent {
  final String videoId;
  final double progress;
  DownloadProgressEvent(this.videoId, this.progress);
}

class DownloadLoadAllEvent extends DownloadEvent {}

// States
class DownloadState {
  final Map<String, double>
  progress; // videoId -> progress bounded (0.0 to 1.0)
  final Map<String, String> completed; // videoId -> filePath
  final List<Map<String, dynamic>> downloadedTracks;

  const DownloadState({
    this.progress = const {},
    this.completed = const {},
    this.downloadedTracks = const [],
  });

  bool isDownloaded(String videoId) => completed.containsKey(videoId);
  bool isDownloading(String videoId) => progress.containsKey(videoId);

  DownloadState copyWith({
    Map<String, double>? progress,
    Map<String, String>? completed,
    List<Map<String, dynamic>>? downloadedTracks,
  }) {
    return DownloadState(
      progress: progress ?? this.progress,
      completed: completed ?? this.completed,
      downloadedTracks: downloadedTracks ?? this.downloadedTracks,
    );
  }
}

class DownloadBloc extends Bloc<DownloadEvent, DownloadState> {
  int _libraryRevision = 0;
  bool _libraryLoaded = false;
  final _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 120),
    ),
  );

  DownloadBloc() : super(const DownloadState()) {
    on<DownloadLoadAllEvent>(_onLoadAll);
    on<DownloadStartEvent>(_onStart);
    on<DownloadRemoveEvent>(_onRemove);
    on<DownloadFailEvent>(_onFail);
    on<DownloadProgressEvent>(_onProgress);
    add(DownloadLoadAllEvent());
  }

  Future<void> _onLoadAll(
    DownloadLoadAllEvent event,
    Emitter<DownloadState> emit,
  ) async {
    final revision = ++_libraryRevision;
    final rawDownloads = await DatabaseService.instance.getAllDownloads();
    final validDownloads = <Map<String, dynamic>>[];
    final completedMap = <String, String>{};
    // Search can trigger the first scan. Keep filesystem I/O off the UI
    // thread and limit pending checks for very large offline libraries.
    const batchSize = 16;
    for (var start = 0; start < rawDownloads.length; start += batchSize) {
      final batch = rawDownloads.skip(start).take(batchSize).toList();
      final exists = await Future.wait(batch.map((row) async {
        final path = row['filePath'] as String? ?? '';
        return path.isNotEmpty && await File(path).exists();
      }));
      for (var i = 0; i < batch.length; i++) {
        if (isClosed || revision != _libraryRevision) return;
        final row = batch[i];
        final id = (row['trackData'] as Map<String, String>)['videoId'] ?? '';
        if (id.isEmpty) continue;
        if (exists[i]) {
          completedMap[id] = row['filePath'] as String;
          validDownloads.add(row);
        } else {
          await DatabaseService.instance.removeDownload(id);
        }
      }
    }
    if (!isClosed && revision == _libraryRevision) {
      _libraryLoaded = true;
      emit(state.copyWith(completed: completedMap, downloadedTracks: validDownloads));
    }
  }

  Future<void> _onStart(
    DownloadStartEvent event,
    Emitter<DownloadState> emit,
  ) async {
    final track = event.track;
    final videoId = track['videoId'];
    if (videoId == null) return;

    if (state.completed.containsKey(videoId) ||
        state.progress.containsKey(videoId)) {
      return; // Already downloading or downloaded
    }

    // Set initial progress
    final newProgress = Map<String, double>.from(state.progress);
    newProgress[videoId] = 0.01;
    emit(state.copyWith(progress: newProgress));

    final res = await PythonService.getStreamUrl(videoId);
    if (res is Success<Map<String, String?>>) {
      final url = res.data['url'];
      if (url == null) {
        _failDownload(videoId);
        return;
      }

      try {
        Directory? dir;
        if (Platform.isAndroid) {
          try {
            final extDirs = await getExternalStorageDirectories(
              type: StorageDirectory.music,
            );
            if (extDirs != null && extDirs.isNotEmpty) {
              dir = extDirs.first;
            }
          } catch (_) {}
        }
        dir ??= await getApplicationDocumentsDirectory();
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }

        final rawTitle =
            (track['title'] ?? '').replaceAll(RegExp(r'[\\/:*?"<>|]'), '').trim();
        final safePrefix = rawTitle.isNotEmpty ? rawTitle : 'track';
        final filePath = '${dir.path}/${safePrefix}_$videoId.m4a';

        double lastEmitted = 0.01;
        DateTime lastEmitAt = DateTime.now();
        try {
          await _dio.download(
            url,
            filePath,
            onReceiveProgress: (rec, total) {
              if (total > 0 && !isClosed) {
                final ratio = (rec / total).clamp(0.01, 0.99);
                final now = DateTime.now();
                if ((ratio - lastEmitted) >= 0.05 ||
                    now.difference(lastEmitAt).inMilliseconds >= 300) {
                  lastEmitted = ratio;
                  lastEmitAt = now;
                  add(DownloadProgressEvent(videoId, ratio));
                }
              }
            },
          );
        } catch (e) {
          final partial = File(filePath);
          if (await partial.exists()) {
            await partial.delete();
          }
          rethrow;
        }

        await DatabaseService.instance.addDownload(track, filePath);
        if (isClosed) return;
        _libraryRevision++;

        final finalProgress = Map<String, double>.from(state.progress);
        finalProgress.remove(videoId);

        final finalCompleted = Map<String, String>.from(state.completed);
        finalCompleted[videoId] = filePath;

        // Update the validated list directly. Rescan only if this write
        // overtook the first scan, which may still contain older files.
        emit(state.copyWith(
          progress: finalProgress,
          completed: finalCompleted,
          downloadedTracks: [
            {'trackData': track, 'filePath': filePath},
            ...state.downloadedTracks.where((d) => d['trackData']['videoId'] != videoId),
          ],
        ));
        if (!_libraryLoaded) add(DownloadLoadAllEvent());
      } catch (e) {
        _failDownload(videoId);
      }
    } else {
      _failDownload(videoId);
    }
  }

  void _failDownload(String videoId) {
    if (isClosed) return;
    add(DownloadFailEvent(videoId));
  }

  void _onFail(
    DownloadFailEvent event,
    Emitter<DownloadState> emit,
  ) {
    final newProgress = Map<String, double>.from(state.progress);
    newProgress.remove(event.videoId);
    emit(state.copyWith(progress: newProgress));
  }

  void _onProgress(
    DownloadProgressEvent event,
    Emitter<DownloadState> emit,
  ) {
    if (!state.progress.containsKey(event.videoId)) return;
    final newProgress = Map<String, double>.from(state.progress);
    newProgress[event.videoId] = event.progress;
    emit(state.copyWith(progress: newProgress));
  }

  Future<void> _onRemove(
    DownloadRemoveEvent event,
    Emitter<DownloadState> emit,
  ) async {
    final videoId = event.videoId;

    final dbDownload = await DatabaseService.instance.getDownload(videoId);
    if (dbDownload != null) {
      final file = File(dbDownload['filePath'] as String);
      if (await file.exists()) {
        await file.delete();
      }
    }

    await DatabaseService.instance.removeDownload(videoId);
    if (isClosed) return;
    _libraryRevision++;
    emit(state.copyWith(
      completed: {...state.completed}..remove(videoId),
      downloadedTracks: state.downloadedTracks
          .where((d) => d['trackData']['videoId'] != videoId)
          .toList(),
    ));
    if (!_libraryLoaded) add(DownloadLoadAllEvent());
  }
}
