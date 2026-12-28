import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:palette_generator/palette_generator.dart';

import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/recommender_service.dart';
import 'package:ember_flutter/utils/result.dart';
import 'package:ember_flutter/blocs/audio/audio_event.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';

class AudioBloc extends Bloc<AudioEvent, AudioState> {
  final AndroidEqualizer equalizer = AndroidEqualizer();
  late final AudioPlayer player;

  // ignore: deprecated_member_use
  ConcatenatingAudioSource _playlist = ConcatenatingAudioSource(children: []);
  int _preloadTicket = 0;
  int _requestedQueueLength = 0;
  AudioPlayQueue? _loadingQueue;
  String? _primingId;
  Future<List<Map<String, String>>>? _pendingRadio;
  List<Map<String, String>>? _radioBase;
  int _radioGeneration = -1;
  final void Function(Map<String, String>)? onTrackStarted;
  bool _sourceReady = false;
  bool _isRecoveringError = false;
  bool _isHandlingCompletion = false;
  bool _shouldBePlaying = false;
  bool _wakeLockHeld = false;
  bool _audioSessionActive = false;
  int _queueGeneration = 0;
  DateTime _lastPositionProgressAt = DateTime.now();
  Duration _lastRecordedPosition = Duration.zero;
  final Map<String, int> _trackRetryCounts = {};
  final Map<String, Duration> _lastKnownPositions = {};

  // Play-session telemetry & live queue steering
  Map<String, String>? _sessionTrack;
  Map<String, String>? _lastEnjoyedTrack;
  int _sessionAccumulatedMs = 0;
  int _sessionDurationMs = 0;
  bool _reportedStart = false;
  DateTime? _sessionPlayStartedAt;
  String _sessionSource = 'queue';

  // Storage of stream subs
  StreamSubscription? _currentIndexSub;
  StreamSubscription? _playerStateSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<PlayerException>? _errorSub;
  StreamSubscription<AudioDevicesChangedEvent>? _devicesChangedSub;
  Timer? _resumeSaveTimer;
  Timer? _stallWatchdogTimer;
  bool _radioLoadingIndicator = false;

  AudioBloc({this.onTrackStarted, AudioPlayer? audioPlayer}) : super(const AudioState()) {
    // Instantiate AudioPlayer without attaching AndroidEqualizer in AudioPipeline;
    // enabling android.media.audiofx.Equalizer by default conflicts with Bluetooth
    // A2DP/LE Audio offload and HAL routing on many Android devices, muting earbuds.
    // Start with a small amount of playable audio. Keep the larger buffer
    // for rebuffering and the full steady-state buffer for unstable networks.
    player = audioPlayer ?? AudioPlayer(
      audioLoadConfiguration: const AudioLoadConfiguration(
        androidLoadControl: AndroidLoadControl(
          minBufferDuration: Duration(seconds: 20),
          maxBufferDuration: Duration(seconds: 90),
          bufferForPlaybackDuration: Duration(milliseconds: 220),
          bufferForPlaybackAfterRebufferDuration: Duration(milliseconds: 1200),
        ),
      ),
    );

    _initAudioSession();
    _loadResumeState();

    _resumeSaveTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (_sourceReady && player.playing && state.currentTrack != null) {
        DatabaseService.instance.saveResumeState(
            state.currentTrack!, player.position.inMilliseconds);
      }
    });

    _stallWatchdogTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _checkPlaybackStall();
    });

    on<AudioPlayQueue>(_onPlayQueue);
    on<AudioPause>((event, emit) {
      _shouldBePlaying = false;
      _syncWakeLock();
      player.pause();
      if (_sourceReady && state.currentTrack != null) {
        DatabaseService.instance.saveResumeState(
            state.currentTrack!, player.position.inMilliseconds);
      }
    });
    on<AudioResume>((event, emit) async {
      _shouldBePlaying = true;
      _lastPositionProgressAt = DateTime.now();
      _syncWakeLock();
      if (state.isFetchingStream) return;
      if (player.audioSource == null &&
          state.currentTrack != null &&
          state.queue.isEmpty) {
        add(AudioPlayQueue([state.currentTrack!], startIndex: 0));
      } else if ((!_sourceReady || player.processingState == ProcessingState.idle) &&
          state.currentTrack != null) {
        final videoId = state.currentTrack!['videoId'];
        final idx = _currentQueueIndex();
        if (idx >= 0 && idx < state.queue.length) {
          add(
            AudioPlayQueue(
              state.queue,
              startIndex: idx,
              initialPosition: videoId != null ? _lastKnownPositions[videoId] : null,
            ),
          );
        }
      } else {
        final gen = _queueGeneration;
        await _ensureAudioSessionActive();
        if (!isClosed && gen == _queueGeneration && _shouldBePlaying) {
          unawaited(player.play());
        }
      }
    });

    on<AudioSetResumeState>((event, emit) {
      if (_queueGeneration != 0 || state.currentTrack != null) return;
      emit(state.copyWith(
        currentTrack: event.track,
        resumePositionMs: event.positionMs,
      ));
    });

    on<AudioStop>((event, emit) {
      _queueGeneration++;
      PythonService.discardQueuedPreloads();
      _sourceReady = false;
      _flushSessionTelemetry();
      emit(state.copyWith(isFetchingStream: false));
      _shouldBePlaying = false;
      _audioSessionActive = false;
      _syncWakeLock();
      return player.stop();
    });
    on<AudioClear>((event, emit) {
      PythonService.discardQueuedPreloads();
      _shouldBePlaying = false;
      _audioSessionActive = false;
      _queueGeneration++;
      _sourceReady = false;
      _flushSessionTelemetry();
      _lastKnownPositions.clear();
      _syncWakeLock();
      player.stop();
      emit(const AudioState());
    });
    on<AudioSeekToNext>(_onSeekToNext);
    on<AudioSeekToPrevious>(_onSeekToPrevious);
    on<AudioJumpToQueueIndex>(_onJumpToQueueIndex);

    // Internal state updates from streams
    on<AudioPlayerStateChanged>((event, emit) {
      final wasPlaying = state.playerState?.playing == true;
      emit(state.copyWith(playerState: event.playerState));
      if (!_sourceReady || state.isFetchingStream) {
        _syncWakeLock();
        return;
      }
      if (event.playerState.playing && player.playing) {
        _shouldBePlaying = true;
      } else if (wasPlaying && !player.playing &&
          (event.playerState.processingState == ProcessingState.ready ||
              event.playerState.processingState == ProcessingState.buffering)) {
        _shouldBePlaying = false;
      }
      _syncSessionClock();
      _syncWakeLock();
      if (event.playerState.processingState == ProcessingState.completed) {
        _handlePlaybackCompleted();
      } else if (event.playerState.processingState == ProcessingState.idle &&
          _shouldBePlaying &&
          !state.isFetchingStream &&
          !_isRecoveringError &&
          !_isHandlingCompletion &&
          player.audioSource != null &&
          state.currentTrack != null) {
        // Native player dropped to idle unexpectedly (e.g., lock-screen socket drop).
        _recoverCurrentTrack(forceRefresh: true);
      }
    });

    on<AudioCurrentIndexChanged>(_onCurrentIndexChanged);
    on<AudioDominantColorUpdated>((event, emit) {
      emit(state.copyWith(dominantColor: event.color));
    });

    on<AudioUpdateQueue>((event, emit) {
      if (event.generation != _queueGeneration ||
          !identical(event.baseQueue, state.queue)) {
        return;
      }
      emit(state.copyWith(queue: event.newQueue));
      _preloadNext(_currentQueueIndex() + 1);
    });

    on<AudioPlayNext>(_onPlayNext);
    on<AudioAddToQueue>(_onAddToQueue);
    on<AudioToggleShuffle>(_onToggleShuffle);
    on<AudioCycleRepeatMode>(_onCycleRepeatMode);
    on<AudioReorderQueue>(_onReorderQueue);

    _currentIndexSub = player.currentIndexStream.listen((index) {
      add(AudioCurrentIndexChanged(index));
    });

    _playerStateSub = player.playerStateStream.listen((state) {
      add(AudioPlayerStateChanged(state));
    });

    _positionSub = player.positionStream.listen((position) {
      if (!_sourceReady || state.isFetchingStream) return;
      if (position != _lastRecordedPosition) {
        _lastRecordedPosition = position;
        _lastPositionProgressAt = DateTime.now();
      }
      final videoId = state.currentTrack?['videoId'];
      if (videoId != null && position > Duration.zero && player.playing) {
        _sessionDurationMs = player.duration?.inMilliseconds ?? _sessionDurationMs;
        _lastKnownPositions[videoId] = position;
      }
    });

    _errorSub = player.errorStream.listen(_onPlayerError);
  }

  Future<void> _initAudioSession() async {
    try {
      final session = await AudioSession.instance;
      if (!session.isConfigured) {
        await session.configure(const AudioSessionConfiguration.music());
      }
      _devicesChangedSub =
          session.devicesChangedEventStream.listen((event) async {
        final hasAddedOutput = event.devicesAdded.any(
          (device) => device.isOutput,
        );
        if (hasAddedOutput && !isClosed && player.playing) {
          await session.setActive(true);
        }
      });
    } catch (e) {
      debugPrint("Error initializing AudioSession: $e");
    }
  }

  Future<void> _loadResumeState() async {
    Map<String, dynamic>? resumeState;
    try {
      resumeState = await DatabaseService.instance.getResumeState();
    } catch (e) {
      debugPrint('Could not restore last track: $e');
      return;
    }
    if (!isClosed && _queueGeneration == 0 && resumeState != null &&
        state.currentTrack == null &&
        state.queue.isEmpty) {
      final track = resumeState['track'] as Map<String, String>;
      final positionMs = resumeState['positionMs'] as int;
      add(AudioSetResumeState(track, positionMs));
      if (track['artworkUrl'] != null && track['artworkUrl']!.isNotEmpty) {
        _updatePalette(track['artworkUrl']!);
      }
      unawaited(prepareTrack(track, speculative: true));
    }
  }

  @override
  Future<void> close() {
    _queueGeneration++;
    PythonService.discardQueuedPreloads();
    _flushSessionTelemetry();
    _currentIndexSub?.cancel();
    _playerStateSub?.cancel();
    _positionSub?.cancel();
    _errorSub?.cancel();
    _devicesChangedSub?.cancel();
    _resumeSaveTimer?.cancel();
    _stallWatchdogTimer?.cancel();
    _shouldBePlaying = false;
    PythonService.setPlaybackWakeLock(false);
    if (_sourceReady && state.currentTrack != null) {
      DatabaseService.instance
          .saveResumeState(state.currentTrack!, player.position.inMilliseconds);
    }
    player.dispose();
    return super.close();
  }

  Future<void> _ensureAudioSessionActive() async {
    if (_audioSessionActive) return;
    try {
      final session = await AudioSession.instance;
      await session.setActive(true);
      _audioSessionActive = true;
    } catch (_) {}
  }

  void _syncWakeLock({bool forceFetching = false}) {
    final processing = player.processingState;
    final wantLock = forceFetching ||
        _shouldBePlaying ||
        state.isFetchingStream ||
        player.playing ||
        processing == ProcessingState.loading ||
        processing == ProcessingState.buffering;
    if (wantLock != _wakeLockHeld) {
      _wakeLockHeld = wantLock;
      PythonService.setPlaybackWakeLock(wantLock);
    }
  }

  int _currentQueueIndex() {
    final track = state.currentTrack;
    if (track == null || state.queue.isEmpty) return -1;
    if (state.isFetchingStream) return state.nativeIndexOffset;
    if (player.audioSource != null && player.currentIndex != null) {
      final candidate = state.nativeIndexOffset + player.currentIndex!;
      if (candidate >= 0 &&
          candidate < state.queue.length &&
          state.queue[candidate]['videoId'] == track['videoId']) {
        return candidate;
      }
    }
    return state.queue.indexWhere((t) => t['videoId'] == track['videoId']);
  }

  void _checkPlaybackStall() {
    if (isClosed ||
        !_shouldBePlaying ||
        state.isFetchingStream ||
        _isRecoveringError ||
        _isHandlingCompletion ||
        state.currentTrack == null) {
      return;
    }

    final proc = player.processingState;
    if (proc == ProcessingState.idle && player.audioSource != null) {
      _recoverCurrentTrack(forceRefresh: true);
      return;
    }

    if ((proc == ProcessingState.buffering || proc == ProcessingState.loading) &&
        DateTime.now().difference(_lastPositionProgressAt) >
            const Duration(seconds: 8)) {
      _recoverCurrentTrack(forceRefresh: true);
    }
  }

  Future<void> _recoverCurrentTrack({bool forceRefresh = true}) async {
    if (isClosed || _isRecoveringError || state.queue.isEmpty) return;
    _isRecoveringError = true;
    final gen = _queueGeneration;
    try {
      final currQueueIndex = _currentQueueIndex();
      if (currQueueIndex < 0 || currQueueIndex >= state.queue.length) return;
      final track = state.queue[currQueueIndex];
      final videoId = track['videoId'];
      final savedPos =
          videoId != null ? (_lastKnownPositions[videoId] ?? player.position) : player.position;

      if (videoId != null && (_trackRetryCounts[videoId] ?? 0) < 2) {
        final attempt = (_trackRetryCounts[videoId] ?? 0) + 1;
        _trackRetryCounts[videoId] = attempt;
        if (forceRefresh) {
          await PythonService.invalidateStreamUrl(videoId);
        }
        await Future.delayed(Duration(milliseconds: 300 * attempt));
        if (!isClosed && gen == _queueGeneration && _shouldBePlaying && _currentQueueIndex() == currQueueIndex) {
          _lastPositionProgressAt = DateTime.now();
          add(
            AudioPlayQueue(
              state.queue,
              startIndex: currQueueIndex,
              initialPosition:
                  savedPos > const Duration(seconds: 2) ? savedPos : Duration.zero,
              isRecovery: true,
            ),
          );
          return;
        }
      }

      if (currQueueIndex + 1 < state.queue.length && !isClosed && gen == _queueGeneration && _shouldBePlaying && _currentQueueIndex() == currQueueIndex) {
        add(AudioPlayQueue(state.queue, startIndex: currQueueIndex + 1));
      } else if (!isClosed && gen == _queueGeneration && _currentQueueIndex() == currQueueIndex) {
        _shouldBePlaying = false;
        _syncWakeLock();
        await player.stop();
      }
    } finally {
      _isRecoveringError = false;
    }
  }

  Future<void> _updatePalette(String url) async {
    try {
      final palette = await PaletteGenerator.fromImageProvider(
        ResizeImage(
          CachedNetworkImageProvider(url),
          width: 64,
          height: 64,
        ),
      );
      final dominantColor =
          palette.dominantColor?.color ?? palette.mutedColor?.color;
      if (dominantColor != null && !isClosed &&
          state.currentTrack?['artworkUrl'] == url) {
        add(AudioDominantColorUpdated(dominantColor));
      }
    } catch (e) {
      // Ignored
    }
  }

  void _beginSessionTelemetry(Map<String, String> track, {String source = 'queue'}) {
    if (_sessionTrack?['videoId'] == track['videoId']) return;
    _flushSessionTelemetry();
    _sessionTrack = track;
    _reportedStart = false;
    _sessionDurationMs = player.duration?.inMilliseconds ?? 0;
    _sessionSource = source;
    _syncSessionClock();
  }

  // Count audible time only. just_audio can report playing during buffering.
  void _syncSessionClock() {
    final track = _sessionTrack;
    if (track == null) return;
    if (_sourceReady && player.playing && player.processingState == ProcessingState.ready) {
      _sessionPlayStartedAt ??= DateTime.now();
      _sessionDurationMs = player.duration?.inMilliseconds ?? _sessionDurationMs;
      if (!_reportedStart) {
        _reportedStart = true;
        onTrackStarted?.call(track);
      }
    } else if (_sessionPlayStartedAt != null) {
      _sessionAccumulatedMs += DateTime.now().difference(_sessionPlayStartedAt!).inMilliseconds;
      _sessionPlayStartedAt = null;
    }
  }

  void _flushSessionTelemetry() {
    final track = _sessionTrack;
    if (track == null) return;
    final playedMs = _sessionAccumulatedMs + (_sessionPlayStartedAt == null
        ? 0 : DateTime.now().difference(_sessionPlayStartedAt!).inMilliseconds);
    _sessionTrack = null;
    _sessionPlayStartedAt = null;
    _sessionAccumulatedMs = 0;
    if (playedMs < 1500) return;

    // Keep explicit queue items intact. Use the last enjoyed track as a
    // secondary seed when the next radio extension is needed.
    if (playedMs >= 20000) _lastEnjoyedTrack = track;
    unawaited(RecommenderService.instance.recordPlaybackTelemetry(
      track: track,
      playedMs: playedMs,
      durationMs: _sessionDurationMs,
      source: _sessionSource,
    ).catchError((Object e) {
      debugPrint('Could not save play event: $e');
      return false;
    }));
  }

  /// Prepare metadata only. Never start a player, take audio focus, change the
  /// queue, or log a listen until a tap is confirmed.
  Future<void> prepareTrack(Map<String, String> track, {bool speculative = false}) async {
    final id = track['videoId'] ?? '';
    final type = track['type'] ?? 'song';
    if (isClosed || id.isEmpty || (type != 'song' && type != 'video') ||
        PythonService.getCachedStreamUrlSync(id) != null) {
      return;
    }
    if (speculative && (_primingId != null || state.isFetchingStream)) return;
    if (speculative) _primingId = id;
    try {
      final download = await DatabaseService.instance.getDownload(id);
      if (download != null || isClosed || (speculative && state.isFetchingStream)) {
        return;
      }
      await PythonService.getStreamUrl(id, preload: speculative);
    } catch (e) {
      debugPrint('Could not prepare playback metadata: $e');
    } finally {
      if (speculative) _primingId = null;
    }
  }

  // Only seek inside the prepared player if the requested queue still lines
  // up with every native entry. The same song in a different playlist must
  // play the newly selected playlist's remaining tracks.
  bool _canReuseQueue(AudioPlayQueue event) {
    final proc = player.processingState;
    if (event.isRecovery || !_sourceReady || state.isFetchingStream ||
        (proc != ProcessingState.ready && proc != ProcessingState.buffering)) {
      return false;
    }
    final nativeIndex = event.startIndex - state.nativeIndexOffset;
    if (nativeIndex < 0 || nativeIndex >= _playlist.length) return false;
    final tracks = event.tracks;
    if (tracks.length > state.queue.length ||
        (tracks.length != state.queue.length && tracks.length != _requestedQueueLength)) {
      return false;
    }
    for (var i = 0; i < tracks.length; i++) {
      if (tracks[i]['videoId'] != state.queue[i]['videoId']) return false;
    }
    final sequence = _playlist.sequence;
    for (var i = 0; i < sequence.length; i++) {
      final item = sequence[i].tag;
      final position = state.nativeIndexOffset + i;
      if (position >= state.queue.length || item is! MediaItem ||
          item.id != state.queue[position]['videoId']) {
        return false;
      }
    }
    return true;
  }

  Future<void> _onPlayQueue(
    AudioPlayQueue event,
    Emitter<AudioState> emit,
  ) async {
    final offset = event.startIndex;
    if (offset < 0 || offset >= event.tracks.length) return;
    // A second tap during native buffering used to tear down the very
    // source we were waiting for. A different queue or seek still wins.
    if (state.isFetchingStream && !event.isRecovery && _loadingQueue == event) {
      _shouldBePlaying = true;
      return;
    }
    _loadingQueue = event;
    try {
      await _startQueue(event, emit);
    } finally {
      if (identical(_loadingQueue, event)) _loadingQueue = null;
    }
  }

  Future<void> _startQueue(
    AudioPlayQueue event,
    Emitter<AudioState> emit,
  ) async {
    final offset = event.startIndex;
    final gen = ++_queueGeneration;
    bool current() => !isClosed && !emit.isDone && gen == _queueGeneration;
    final reuse = _canReuseQueue(event);
    final queue = reuse ? state.queue : List<Map<String, String>>.from(event.tracks);
    if (!reuse) _requestedQueueLength = queue.length;
    final track = queue[offset];
    final videoId = track['videoId'] ?? '';
    if (!reuse) PythonService.discardQueuedPreloads(keep: videoId);
    final resumeMs = state.currentTrack?['videoId'] == videoId
        ? state.resumePositionMs ?? 0 : 0;
    final startPosition = event.initialPosition ?? Duration(milliseconds: resumeMs);

    _sourceReady = false;
    _shouldBePlaying = true;
    _lastPositionProgressAt = DateTime.now();
    if (!event.isRecovery) {
      _trackRetryCounts.clear();
      _flushSessionTelemetry();
    } else {
      _syncSessionClock();
    }
    emit(state.copyWithNullified(dominantColor: true).copyWith(
      queue: queue,
      nativeIndexOffset: reuse ? state.nativeIndexOffset : offset,
      currentTrack: track,
      resumePositionMs: 0,
      isFetchingStream: true,
    ));
    _syncWakeLock();
    final session = _ensureAudioSessionActive();
    var permanent = false;
    try {
      if (reuse) {
        final nativeIndex = offset - state.nativeIndexOffset;
        await Future.wait([
          player.seek(startPosition, index: nativeIndex).timeout(const Duration(seconds: 5)),
          session,
        ]);
      } else {
        // Resolve concurrently with pausing. Stop would tear down Android's
        // foreground audio service and add another startup to every switch.
        final pause = player.playing ? player.pause() : Future<void>.value();
        final resolved = await _createAudioSource(track, forceRefresh: event.isRecovery);
        if (!current()) return;
        permanent = resolved.permanent;
        final firstSource = resolved.source;
        if (firstSource == null) throw StateError('No playable source');
        await pause;
        if (!current()) return;
        // ignore: deprecated_member_use
        final playlist = ConcatenatingAudioSource(children: [firstSource]);
        _playlist = playlist;
        await Future.wait([
          player.setAudioSource(playlist, initialPosition: startPosition)
              .timeout(const Duration(seconds: 10)),
          session,
        ]);
      }
      if (!current()) return;
      _sourceReady = true;
      emit(state.copyWith(isFetchingStream: false));
      _lastPositionProgressAt = DateTime.now();
      _beginSessionTelemetry(track);
      if (_shouldBePlaying && !player.playing) unawaited(player.play());
      _syncWakeLock();
      unawaited(_preloadNext(offset + 1));
      // Palette computation competes with decoding and should follow play.
      if ((track['artworkUrl'] ?? '').isNotEmpty) {
        unawaited(_updatePalette(track['artworkUrl']!));
      }
      return;
    } catch (e) {
      if (!current()) return;
      debugPrint('Error preparing audio source for $videoId: $e');
    }

    if (!current()) return;
    final attempt = (_trackRetryCounts[videoId] ?? 0) + 1;
    if (!permanent && videoId.isNotEmpty && attempt <= 2 && _shouldBePlaying) {
      _trackRetryCounts[videoId] = attempt;
      await PythonService.invalidateStreamUrl(videoId);
      if (attempt > 1) await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!current()) return;
      if (_shouldBePlaying) {
        add(AudioPlayQueue(state.queue, startIndex: offset,
            initialPosition: startPosition, isRecovery: true));
        return;
      }
    }
    if (offset + 1 < state.queue.length && _shouldBePlaying) {
      add(AudioPlayQueue(state.queue, startIndex: offset + 1));
    } else {
      _shouldBePlaying = false;
      emit(state.copyWith(isFetchingStream: false));
      await player.stop();
      if (current()) _syncWakeLock();
    }
  }

  Future<void> _onCurrentIndexChanged(
    AudioCurrentIndexChanged event,
    Emitter<AudioState> emit,
  ) async {
    final index = event.index;
    if (!_sourceReady || state.isFetchingStream || index != player.currentIndex) return;
    if (index != null && state.queue.isNotEmpty) {
      final queueIndex = state.nativeIndexOffset + index;
      if (queueIndex < state.queue.length) {
        final track = state.queue[queueIndex];
        if (track['videoId'] == state.currentTrack?['videoId']) return;
        _lastPositionProgressAt = DateTime.now();
        _lastRecordedPosition = Duration.zero;
        _beginSessionTelemetry(track, source: 'autoplay');

        emit(
          state
              .copyWithNullified(dominantColor: true)
              .copyWith(currentTrack: track),
        );

        if (track['artworkUrl'] != null && track['artworkUrl']!.isNotEmpty) {
          _updatePalette(track['artworkUrl']!);
        }

        // Ensure gapless playback by preloading the next 3 tracks instead of just 1
        _preloadNext(queueIndex + 1);
      }
    }
  }

  bool _canSeekNativeIndex(int targetIndex) {
    final proc = player.processingState;
    return _sourceReady &&
        !state.isFetchingStream &&
        (proc == ProcessingState.ready || proc == ProcessingState.buffering) &&
        targetIndex >= state.nativeIndexOffset &&
        targetIndex < (state.nativeIndexOffset + _playlist.length);
  }

  Future<void> _switchToQueueIndex(
    int targetIndex,
    List<Map<String, String>> activeQueue,
    Emitter<AudioState> emit, {
    required int gen,
  }) async {
    if (targetIndex < 0 || targetIndex >= activeQueue.length) return;
    if (_canSeekNativeIndex(targetIndex)) {
      final track = activeQueue[targetIndex];
      final nativeIndex = targetIndex - state.nativeIndexOffset;
      _trackRetryCounts.clear();
      _lastPositionProgressAt = DateTime.now();
      _lastRecordedPosition = Duration.zero;
      _beginSessionTelemetry(track);
      emit(
        state
            .copyWithNullified(dominantColor: true)
            .copyWith(currentTrack: track, resumePositionMs: 0),
      );
      if ((track['artworkUrl'] ?? '').isNotEmpty) {
        unawaited(_updatePalette(track['artworkUrl']!));
      }
      unawaited(_preloadNext(targetIndex + 1));
      try {
        await Future.wait([
          player
              .seek(Duration.zero, index: nativeIndex)
              .timeout(const Duration(seconds: 4)),
          _ensureAudioSessionActive(),
        ]);
        if (!isClosed &&
            gen == _queueGeneration &&
            _shouldBePlaying &&
            player.processingState != ProcessingState.loading &&
            player.processingState != ProcessingState.idle) {
          if (!player.playing) unawaited(player.play());
          return;
        }
      } catch (e) {
        debugPrint('Native seek switch failed, rebuilding source: $e');
      }
    }
    if (!isClosed && gen == _queueGeneration && _shouldBePlaying) {
      add(AudioPlayQueue(activeQueue, startIndex: targetIndex));
    }
  }

  Future<void> _onSeekToNext(
    AudioSeekToNext event,
    Emitter<AudioState> emit,
  ) async {
    if (state.queue.isEmpty) return;
    _shouldBePlaying = true;
    _lastPositionProgressAt = DateTime.now();
    _syncWakeLock();
    final gen = _queueGeneration;
    final currIdx = _currentQueueIndex();
    var nextQueueIndex = currIdx + 1;
    var activeQueue = state.queue;

    if (nextQueueIndex >= activeQueue.length) {
      if (state.loopMode == LoopMode.all && activeQueue.isNotEmpty) {
        nextQueueIndex = 0;
      } else {
        _radioLoadingIndicator = true;
        emit(state.copyWith(isFetchingStream: true));
        activeQueue = await _checkAndLoadRadio(baseQueue: activeQueue);
        if (isClosed || gen != _queueGeneration) return;
        _radioLoadingIndicator = false;
        if (nextQueueIndex >= activeQueue.length || !_shouldBePlaying) {
          emit(state.copyWith(isFetchingStream: false));
          return;
        }
        emit(state.copyWith(isFetchingStream: false));
      }
    }
    if (nextQueueIndex < activeQueue.length &&
        !isClosed &&
        gen == _queueGeneration &&
        _shouldBePlaying) {
      await _switchToQueueIndex(nextQueueIndex, activeQueue, emit, gen: gen);
    } else if (_radioLoadingIndicator) {
      _radioLoadingIndicator = false;
      emit(state.copyWith(isFetchingStream: false));
    }
  }

  Future<void> _onSeekToPrevious(
    AudioSeekToPrevious event,
    Emitter<AudioState> emit,
  ) async {
    if (state.queue.isEmpty) return;
    _shouldBePlaying = true;
    _lastPositionProgressAt = DateTime.now();
    _syncWakeLock();
    final gen = _queueGeneration;
    final currIdx = _currentQueueIndex();

    if (_sourceReady &&
        player.processingState != ProcessingState.loading &&
        player.processingState != ProcessingState.idle &&
        player.position > const Duration(seconds: 3)) {
      await player.seek(Duration.zero);
      if (!player.playing && !isClosed && gen == _queueGeneration && _shouldBePlaying) {
        unawaited(player.play());
      }
      return;
    }

    if (currIdx > 0) {
      await _switchToQueueIndex(currIdx - 1, state.queue, emit, gen: gen);
    } else if (state.loopMode == LoopMode.all && state.queue.length > 1) {
      await _switchToQueueIndex(state.queue.length - 1, state.queue, emit, gen: gen);
    } else if (_sourceReady &&
        player.processingState != ProcessingState.loading &&
        player.processingState != ProcessingState.idle &&
        player.position > const Duration(seconds: 1)) {
      await player.seek(Duration.zero);
    }
  }

  Future<void> _onJumpToQueueIndex(
    AudioJumpToQueueIndex event,
    Emitter<AudioState> emit,
  ) async {
    final targetIndex = event.targetIndex;
    if (targetIndex < 0 || targetIndex >= state.queue.length) return;
    _shouldBePlaying = true;
    _lastPositionProgressAt = DateTime.now();
    _syncWakeLock();
    await _switchToQueueIndex(
      targetIndex,
      state.queue,
      emit,
      gen: _queueGeneration,
    );
  }

  Future<void> _onPlayNext(
    AudioPlayNext event,
    Emitter<AudioState> emit,
  ) async {
    if (state.queue.isEmpty || state.currentTrack == null) {
      add(AudioPlayQueue([event.track], startIndex: 0));
      return;
    }

    final currQueue = _currentQueueIndex();
    final newQueue = List<Map<String, String>>.from(state.queue);
    newQueue.insert(currQueue + 1, event.track);
    emit(state.copyWith(queue: newQueue));
    if (!_sourceReady) return;

    // Rebuild the buffered tail in queue order, even when several Play Next
    // actions arrive before the first of them finishes resolving.
    final playlist = _playlist;
    final start = (player.currentIndex ?? 0) + 1;
    if (playlist.length > start) {
      await playlist.removeRange(start, playlist.length);
    }
    if (!isClosed && identical(playlist, _playlist)) {
      unawaited(_preloadNext(currQueue + 1));
    }
  }

  Future<void> _onAddToQueue(
    AudioAddToQueue event,
    Emitter<AudioState> emit,
  ) async {
    if (state.queue.isEmpty || state.currentTrack == null) {
      add(AudioPlayQueue([event.track], startIndex: 0));
      return;
    }

    final newQueue = List<Map<String, String>>.from(state.queue)
      ..add(event.track);
    emit(state.copyWith(queue: newQueue));

    // If preloading is near the end, ensure next track is queued
    _preloadNext(_currentQueueIndex() + 1);
  }

  Future<({AudioSource? source, bool permanent})> _createAudioSource(
    Map<String, String> track, {
    bool forceRefresh = false,
    bool preload = false,
  }) async {
    final videoId = track['videoId'];
    final type = track['type'] ?? 'song';
    if (videoId == null || videoId.isEmpty || (type != 'song' && type != 'video')) {
      return (source: null, permanent: true);
    }

    try {
      // Offline/Local check first
      String? path;
      try {
        final download = await DatabaseService.instance.getDownload(videoId);
        path = download?['filePath'] as String?;
      } catch (e) {
        debugPrint('Download lookup failed: $e');
      }
      String? audioUrl;
      if (path != null && path.isNotEmpty && await File(path).exists()) {
        audioUrl = Uri.file(path).toString();
      } else {
        final infoResult = await PythonService.getStreamUrl(
          videoId,
          forceRefresh: forceRefresh,
          preload: preload,
        );
        if (infoResult is Success<Map<String, String?>>) {
          audioUrl = infoResult.data['url'];
        } else if (infoResult is Failure<Map<String, String?>> &&
            infoResult.exception is PermanentStreamFailure) {
          return (source: null, permanent: true);
        }
      }

      if (audioUrl != null && audioUrl.isNotEmpty) {
        Uri? artUri;
        if (track['artworkUrl'] != null && track['artworkUrl']!.isNotEmpty) {
          artUri = Uri.tryParse(track['artworkUrl']!);
        }
        final source = AudioSource.uri(
          Uri.parse(audioUrl),
          tag: MediaItem(
            id: videoId,
            album: 'Ember Music',
            artist: track['artist'] ?? 'Unknown Artist',
            title: track['title'] ?? 'Unknown',
            artUri: artUri,
          ),
        );
        return (source: source, permanent: false);
      }
    } catch (e) {
      debugPrint("Error fetching track url for Queue: $e");
    }
    return (source: null, permanent: false);
  }

  Future<void> _onPlayerError(PlayerException error) async {
    if (isClosed || !_sourceReady || !_shouldBePlaying || state.isFetchingStream) return;
    if (error.index != null && error.index != player.currentIndex) return;
    await _recoverCurrentTrack();
  }

  Future<void> _handlePlaybackCompleted() async {
    if (isClosed || _isHandlingCompletion || !_sourceReady || !_shouldBePlaying) return;
    _isHandlingCompletion = true;
    final gen = _queueGeneration;
    try {
      final currNative = player.currentIndex ?? 0;
      final nextQueueIndex = state.nativeIndexOffset + currNative + 1;
      var activeQueue = state.queue;

      if (nextQueueIndex >= activeQueue.length) {
        activeQueue = await _checkAndLoadRadio(baseQueue: activeQueue);
      }

      if (isClosed || gen != _queueGeneration || !_shouldBePlaying) return;

      if (nextQueueIndex < activeQueue.length) {
        if (nextQueueIndex < state.nativeIndexOffset + _playlist.length) {
          final targetNative = nextQueueIndex - state.nativeIndexOffset;
          await player.seek(Duration.zero, index: targetNative);
          if (!isClosed && gen == _queueGeneration && _shouldBePlaying) {
            unawaited(player.play());
          }
        } else {
          add(AudioPlayQueue(activeQueue, startIndex: nextQueueIndex));
        }
      } else if (state.loopMode == LoopMode.all && activeQueue.isNotEmpty) {
        add(AudioPlayQueue(activeQueue, startIndex: 0));
      } else {
        _shouldBePlaying = false;
        _syncWakeLock();
      }
    } finally {
      _isHandlingCompletion = false;
    }
  }

  Future<void> _onToggleShuffle(
    AudioToggleShuffle event,
    Emitter<AudioState> emit,
  ) async {
    final nextShuffle = !state.shuffleEnabled;
    emit(state.copyWith(shuffleEnabled: nextShuffle));

    if (nextShuffle && state.queue.length > 2) {
      final currIdx = _currentQueueIndex();
      if (currIdx >= 0 && currIdx + 1 < state.queue.length) {
        final head = state.queue.sublist(0, currIdx + 1);
        final tail = state.queue.sublist(currIdx + 1)..shuffle();
        final newQueue = [...head, ...tail];
        emit(state.copyWith(queue: newQueue));
        // Trim upcoming preloaded native items beyond current so shuffled order plays next
        final currNative = player.currentIndex ?? 0;
        if (_playlist.length > currNative + 1) {
          // ignore: deprecated_member_use
          await _playlist.removeRange(currNative + 1, _playlist.length);
        }
        _preloadNext(currIdx + 1);
      }
    }
  }

  Future<void> _onCycleRepeatMode(
    AudioCycleRepeatMode event,
    Emitter<AudioState> emit,
  ) async {
    final LoopMode nextMode;
    switch (state.loopMode) {
      case LoopMode.off:
        nextMode = LoopMode.all;
        break;
      case LoopMode.all:
        nextMode = LoopMode.one;
        break;
      case LoopMode.one:
        nextMode = LoopMode.off;
        break;
    }
    await player.setLoopMode(nextMode);
    emit(state.copyWith(loopMode: nextMode));
  }

  Future<void> _onReorderQueue(
    AudioReorderQueue event,
    Emitter<AudioState> emit,
  ) async {
    if (event.oldIndex < 0 || event.oldIndex >= state.queue.length) return;
    int newIndex = event.newIndex;
    if (event.oldIndex < newIndex) newIndex -= 1;
    if (newIndex < 0 || newIndex >= state.queue.length) return;
    if (event.oldIndex == newIndex) return;

    final currIdx = _currentQueueIndex();
    final updated = List<Map<String, String>>.from(state.queue);
    final moved = updated.removeAt(event.oldIndex);
    updated.insert(newIndex, moved);

    int newOffset = state.nativeIndexOffset;
    if (event.oldIndex == currIdx) {
      // Tracked item moved
      newOffset = state.nativeIndexOffset;
    } else if (event.oldIndex < state.nativeIndexOffset &&
        newIndex >= state.nativeIndexOffset) {
      newOffset = (state.nativeIndexOffset - 1).clamp(0, updated.length - 1);
    } else if (event.oldIndex >= state.nativeIndexOffset &&
        newIndex < state.nativeIndexOffset) {
      newOffset = (state.nativeIndexOffset + 1).clamp(0, updated.length - 1);
    }

    emit(state.copyWith(queue: updated, nativeIndexOffset: newOffset));

    final currNative = player.currentIndex ?? 0;
    if (_playlist.length > currNative + 1) {
      // ignore: deprecated_member_use
      await _playlist.removeRange(currNative + 1, _playlist.length);
    }
    if (!isClosed && identical(state.queue, updated)) {
      _preloadNext(_currentQueueIndex() + 1);
    }
  }

  Future<void> _preloadNext(int nextIndex) async {
    if (isClosed || !_sourceReady || state.isFetchingStream || nextIndex < 1) {
      return;
    }
    final gen = _queueGeneration;
    final ticket = ++_preloadTicket;
    final playlist = _playlist;
    final queue = state.queue;
    final offset = state.nativeIndexOffset;
    bool current() => !isClosed && gen == _queueGeneration &&
        ticket == _preloadTicket && identical(playlist, _playlist) &&
        identical(queue, state.queue);

    // Radio and existing queue entries are independent. A slow recommendation
    // request must never delay the track immediately after the current one.
    if (nextIndex + 2 >= queue.length) {
      unawaited(_checkAndLoadRadio(baseQueue: queue));
    }
    final start = offset + playlist.length;
    final end = (nextIndex + 3).clamp(0, queue.length);
    if (start >= end) return;
    final sources = [for (int i = start; i < end; i++) _createAudioSource(queue[i], preload: true)];
    try {
      for (var i = 0; i < sources.length; i++) {
        final source = (await sources[i]).source;
        if (!current() || source == null || offset + playlist.length != start + i) {
          return;
        }
        // Append in order as each resolves, without waiting for the slowest.
        await playlist.add(source);
      }
    } catch (e) {
      if (current()) debugPrint('Could not preload queue: $e');
    }
  }

  Future<List<Map<String, String>>> _checkAndLoadRadio({
    required List<Map<String, String>> baseQueue,
  }) {
    final gen = _queueGeneration;
    if (_pendingRadio != null && gen == _radioGeneration && identical(baseQueue, _radioBase)) {
      return _pendingRadio!;
    }
    _radioBase = baseQueue;
    _radioGeneration = gen;
    return _pendingRadio = _extendRadio(baseQueue, gen).whenComplete(() {
      if (gen == _radioGeneration && identical(baseQueue, _radioBase)) {
        _pendingRadio = null;
        _radioBase = null;
      }
    });
  }

  Future<List<Map<String, String>>> _extendRadio(
    List<Map<String, String>> queue, int gen,
  ) async {
    if (queue.isEmpty) return queue;
    final seed = queue.last;
    final seedId = seed['videoId'] ?? '';
    if (seedId.isEmpty) return queue;
    final enjoyedId = _lastEnjoyedTrack?['videoId'] ?? '';
    final activeIds = queue.map((t) => t['videoId'] ?? '').toSet();
    final sameVibeAnchor = enjoyedId.isNotEmpty &&
        enjoyedId != seedId &&
        RecommenderService.instance.sharesArtistOrCluster(
          seed['artist'],
          _lastEnjoyedTrack?['artist'],
        );
    try {
      final tracks = await RecommenderService.instance.getRecommendations(
        [seedId, if (sameVibeAnchor) enjoyedId],
        currentArtist: seed['artist'],
        seedTitle: seed['title'],
        excludeIds: activeIds,
        limit: 16,
      );
      if (isClosed || gen != _queueGeneration || !identical(queue, state.queue)) {
        return state.queue;
      }
      if (tracks.isNotEmpty) {
        final updated = [...queue, ...tracks.take(12)];
        add(AudioUpdateQueue(updated, queue, gen));
        return updated;
      }
    } catch (e) {
      debugPrint('Autoplay fetch error: $e');
    }
    return state.queue;
  }
}
